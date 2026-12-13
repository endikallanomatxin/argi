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
