# Reference target coverage

## Rule

A retained target set is a set of possible destinations, not automatically an
exhaustive set. In particular:

    known target JOIN unknown alternative != one definite target

Copying a reference does not create authority. Losing one of its possible
origins cannot justify a strong update, definite initialization, generation
renewal, consumption, a new execution loan or an exact captured-region claim.
This applies equally to temporal body facts and published function summaries.

This is distinct from preserving a common observation: every alternative may
share a verified backing relationship without identifying one exact subobject.
The existing reference relations and lexical observations remain useful. Neither
lifetime dependencies nor the absence of a known target proves disjointness.

## What survives losing the exact destination

The [first architecture gate](0.5.md#architecture-gates) needs a middle
case between a known place and unrestricted memory. The following are
proofs about the graph's selection and its observation. Avoid a new
origin table.

| Question | Required proof |
| --- | --- |
| Which contents could change? | An upper bound covering every possible location and affected layout, including an unknown remainder if necessary |
| May this execution touch the selected bytes? | A valid route with the required authority in every applicable alternative, including any traversal |
| Which value and duties can be replaced? | A single current destination per guarded update or the explicit opening of an actual member of a domain. A coverage bound alone cannot authorize an owning overwrite |
| May another action proceed concurrently? | For every compatible pair of alternatives, disjoint footprints or compatible modes, plus protection of the required lifetimes |

Let `cover(p)` enclose all storage that a use of the evaluated observation
`p` could reach directly. A restriction can narrow it only with evidence.
A stored reference reached by that use has its own cover. A join can
preserve a common enclosing range even when the exact selection is lost.
Different branches using the same stable guard need only be compared
where their guards can hold together. Unrelated guards may coincide.
A missing alternative widens the bound. A genuinely empty byte extent
still cannot discharge logical occupancy or cleanup.

**Derivation for a pending write.** A factory returns a bounded view.
Lend a selected element to a worker, keep a second view, and wait using
a local receipt. The [earlier experiment](examples/worker_owned_result/README.md#separation-from-the-callers-local-storage)
exposed two opposite errors in this scenario.

1. If all successful producers prove membership in independently acquired
   external backing, that coverage survives erasure. An arena child can
   retain its parent's coverage. A fresh acquisition must exclude all
   conflicting live grants. A fresh *name*, an integer import with no
   such evidence or a lifetime anchor supplies no exclusion.
2. The worker's use is within that backing, so protect the entire bound
   if necessary. A new lookup through the second view can hit the same
   bytes. It cannot admit another writer, even with a different logical
   index, unless the separation is proved. Protect release, shape changes
   and reset through their own lifetime obligations.
3. A live, distinct local receipt slot is outside this external backing.
   The proof works even if the slot was declared before the borrow. It
   permits accessing the slot. The actual wait also has to authorize its
   captured state and its calls. Never exempt the whole wait operation.
4. Change one provider to return a subrange of caller-supplied storage.
   The external-only bound is now false. Substitute the actual parent.
   If it could include control storage, require separation **before**
   taking the loan. Merely tagging every result of the interface as
   external would make a stack-backed provider unsafe.

This makes coverage a property of the grant and its derivation. It need
not enumerate all historical allocations. A child borrows a bounded part
of a live grant. A split can establish a sibling exclusion by construction.
Copies keep the same ancestry. On a recursive edge carry the bounded
child as the next formal parameter while the caller owns the suspended
remainder. Retain the proof of containment when hiding private ancestors.
Do not extend an ancestry path on every visit or drop the checks against
the caller's frame. If only a coarser enclosure survives, it can block
another loan without proving that the selected contents are initialized.

## Composition requirements

Use the graph's reaching storage versions. Evaluate a base, its index and
each traversed reference exactly once. A reference field's slot and its
referent have distinct lifetimes. Preserve an earlier argument's target
if a later argument replaces the field. A returned reference is justified
by every normal exit of the body, including a result saved before cleanup.
Keep failed checks from paths without a normal return.

For an uncertain write, preserve every possible affected destination and
the possibility of no write to each individual candidate. Apply a strong
update only with evidence for a unique target. A later write through the
same saved selection can discharge its prior value if it certainly replaces
it before any use. Re-evaluating the producer need not select the same
location. A store to one known cell cannot discharge the unknown remainder.
Transport the residual obligation to the caller or reject explicitly.

## Write-conservation gates

A further reduction shows that incomplete virtual destinations are not the only
case. Two independently named `Slot` inputs can alias, even though each has a
complete entry-relative symbolic identity. Writing through one name does not
justify reusing another name's old contents. The same helper is safe when the
caller provides distinct slots, so rejecting its body unconditionally would
replace the soundness gap with a false positive.

Check both precision and safety in the concurrency fixtures.

| Gate | Required result |
| --- | --- |
| [Aliased inputs](examples/incomplete_reference_write/aliased_inputs/main.rg): read after a borrowed target expires, then repair before return | Reject the aliased call |
| 232: the same helper with distinct slots | Accept and return the independent value |
| 233: repair through one input before reading through its alias | Accept and return the replacement value |
| [Incomplete destination](examples/incomplete_reference_write/main.rg): clearing a known candidate does not clear an unrepresented slot | Reject |
| [Caller read](examples/incomplete_reference_write/caller_read/main.rg): the helper returns before the hidden slot is read | Reject. The obligation must cross the call |
| 234: temporarily store and then replace through the same erased reference value | Accept and observe the replacement through the original slot |
| 229/231 and existing collection/view positives | Preserve acceptance |

Include repeated observations from one producer. Contrast repairing the
saved cell and repairing a newly selected cell. Use 235X/236X and 237
alongside the compile-only reductions.

## Additional regression pairs

- 205X–214 cover conditional writes, expiry, reassignment, caller loans
  and independent replacements. Retain the safe controls 121, 177, 201
  and 204 alongside conflict cases.
- 215X–220 cover projected helper results, whole-record and nested
  replacement. Snapshot every reference leaf before changing the target.
- 221X/222, 223X/224 and 225X/226 vary a local alias, dynamic index and
  by-value input field. Check 227X without a pending execution.
- Repeat through erased handles and loops. A conservative effect can
  prevent a conflicting access without proving a specific reference live.
- Check bounded conditional regional stores in concurrency fixture 288.
  Compare dynamic, nested and conditional offsets in 301X, 305X and 306X.
  Backing identity alone cannot justify loading typed reference contents.
