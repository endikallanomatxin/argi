# Safety integration programs

Run the cross-boundary matrix from the repository root on Linux after
`zig build`. It compiles each program separately with one frontend worker.
It never executes a negative, even if it unexpectedly compiles.

```sh
bash plan/safety_repros/check.sh
```

Exit 0 requires every positive to emit an object and every negative to
fail at its designated source line with the expected diagnostic. Exit 2
indicates unsupported cases with no unexpected outcomes. Exit 1 indicates
an unexpected result. Inspect the printed log directory for details.
Register new programs explicitly with their polarity in the script.

Record the first diagnostic for each folder. Check the actual operation
before classifying a rejection. A missing language feature, unsupported
cleanup, compiler error or timeout is a blocker. An old fixture may need
a syntax update before the checker can see its original semantics.

| Family | Positive controls | Required rejection |
| --- | --- | --- |
| Projected construction | `projected_init` initializes two sibling result fields through calls and reads both references | A partial result must not publish the uninitialized sibling |
| Dynamic array | `dynamic_array_straight`, `dynamic_array_reserved`, `dynamic_array_growth` | `dynamic_array_stale` reads an element through an alias saved before reserve |
| Element observation without System | `array_view_live` reads the saved element and `array_view_failed_growth` reads it through two functions after the allocator rejects the second request | `array_view_stale` reads the same element after successful growth. Require a retired backing or expired generation diagnostic at the saved read. |
| Distinct allocator implementations | `array_view_two_allocators` constructs with CAllocator and requests growth from a rejecting provider | A dispatch limitation blocks this positive control. Never accept by assuming all allocators share one receiver layout. |
| Owned elements | `array_owned_strings_straight`, `array_owned_strings`, `array_owned_strings_loop_refreshed` | `array_owned_strings_stale` and `array_owned_strings_loop_saved` retain old observations |
| String | `string_straight`, `string_growth` | `string_stale` uses an expired borrow |
| Allocation outcomes | `allocation_outcome_forwarding` preserves success and failure through wrappers | Add a negative for duplicated or forged authority when integrating |
| Control and ownership | `decision_outcome`, `decision_custody` | `decision_custody_stale` consumes through an alias saved before replacement |

The System controls share an entry dependency. The independent
`array_loop_heap` control grows from capacity one through eight pushes
with CAllocator and checks the last element. If they stop at the same
dependency, isolate that dependency once. Keep the independent CAllocator
control in [frontend tests](../../src/4_semantics/frontend_test_support.zig)
using `-Dtest-filter='compositional array growth'`. Pair the ordinary
[loop parameter](../../tests/feature_tests/collections/183_dynamic_array_push_through_loop_parameter/main.rg)
with the [saved view](../../tests/feature_tests/collections/184X_loop_push_invalidates_array_view/main.rg).
These controls distinguish compiler integration from the loop proof.

## Integration baseline

During the guarded custody migration after `e78b6afd1`, both isolated
CAllocator growth programs emitted objects. Thirteen System programs,
including the stale controls, stopped at the aggregate write through
`p` in `File.init_stdin`. The three decision programs stopped at
unsupported effects or replacement. None of these rejections establishes
the intended negative. Recheck the first diagnostic after changes to
typed writes. Keep the System and isolated results separate.

## Isolated owner transfer

Run `array_owner_custody` with CAllocator to reach insertion without
System, String construction or generic error unwrapping. At `01fa2f31a`
the first unsupported operation is `trusted_opaque_move_in` in
`MaybeUninit.rg`. Even an empty array of owners requires the corresponding
extraction during cleanup analysis.

The program grows from capacity one. No destructor may run during growth.
At scope exit, four calls with weights 1, 5, 25 and 125 must sum to 156.
With four calls, each base-five digit counts destructions of one input
without carrying. This distinguishes duplicate destruction paired with a
lost owner from correct cleanup, independently of destruction order.
