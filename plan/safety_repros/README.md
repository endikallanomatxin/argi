# Safety integration programs

Run the cross-boundary matrix from the repository root on Linux after
`zig build`. It compiles each program separately with one frontend worker.
Use the first command for object emission or the second to link and run
positive controls. Negative programs always use object emission only.

```sh
bash plan/safety_repros/check.sh
bash plan/safety_repros/check.sh --run-positives
```

Exit 0 requires every positive to produce the requested output and,
when executed, return zero. Each negative must fail at its designated
source line with the expected diagnostic. Exit 2
indicates unsupported cases with no unexpected outcomes. Exit 1 indicates
an unexpected result. Inspect the printed log directory for details.
Register new programs explicitly with their polarity in the script.
Compare the same program names across revisions. Count blocked negatives
separately because they have yet to reach the intended safety check.

Record the first diagnostic for each folder. Check the actual operation
before classifying a rejection. A missing language feature, unsupported
cleanup, compiler error or timeout is a blocker. An old fixture may need
a syntax update before the checker can see its original semantics.

| Family | Positive controls | Required rejection |
| --- | --- | --- |
| Declared Virtual transformations | 399 routes a returned observation through unrelated providers. 509 submits to inline and threaded providers through the same parameter. | 400X selects an unpromised origin, 401X changes receiver permission, 402X adds an entry demand and 510X writes before synchronization. |
| Receiver captures | 403 calls a conditional lookup with aliasing, independent or absent captures. 511 shares a caller between refusal and inline execution. | 404X substitutes a private field for an absent origin. 405X and 406X read a stale or suspended capture. |
| Handles in records | Polymorphism 407 forwards two handles with a shared guard and distinct results, then mixes a plain and a capturing provider. 409 runs a destructor after synchronization. | 408X expires only the second result origin. 410X calls the same destructor before synchronization. |
| Receiver layout | 411 uses the same lookup on two providers with different scalar fields, including through cleanup. | 412X expires the displaced guard. 413X omits an ambiguous capture binding. |
| Named receiver slots | 429 reorders two roles, expires an unrelated loan and permits both roles to alias. | 430X and 431X swap the public meanings at erasure and static selection even though the arguments alias. 432X expires just the returned observation. |
| Mapped receiver regions | 414 uses the same erased caller for page and external providers, including refusal. 415 rebuilds the handle after retargeting, waits for a loan, then drops the temporary dependency before release. | 416X uses an old handle after retargeting. 417X expires the permit before dispatch. 418X expires authorization before release. 419X reads the permit before synchronization. |
| Allocator release roles | 420 returns heap and page owners through one erased caller after the providers leave scope. 424 grows a heap array with pages. | 421X escapes local service storage. 422X and 428X lose authorization before erased and static acquisition. 423X loses it before release. 425X reads the old element. 426X violates a static model. 427X uses the wrong grant even though its caller aliases both arguments. |
| Page release | C interop 405 maps and releases through the saved receiver. | 406X moves the captured FFI capability between mapping and release. Require the generation check in the release model. |
| Sender authority | 465 completes simultaneous loans in reverse order in a loop. 469 packages a witness in an external library. | 466X and 470X exchange witnesses, 467X reads before completion and 468X spends a witness twice. 471X destroys an unspent witness. 472X lets borrowed storage expire before aborting. |
| Public handoff without System | 473 joins two workers in reverse order through an ordinary consumer. 475 rejects a request and permits both reads and writes again. | 474X closes another future before reading through an older alias. 476X writes before closing an inline future. |
| Owners and execution | 477 moves two owners through an external slot and erased calls, lends one capture and destroys the other owner before synchronization | 478X gives the two owners the same capture. The other destructor reads through the pending loan. |
| [Mixed populations](../safety_consolidation.md#insertions-before-an-open-selection) | Ownership 474 uses the same helper on empty and populated inputs. Concurrency 506 lends one of two transferred captures while destroying the other owner. | 475X closes early, 476X reads an expired capture. Concurrency 507X and 508X lend the entry or inserted capture before destroying the selection. |
| Execution through a provider | 01 joins a writer, 05 handles refusal, 115 forwards through another provider, 144 moves and drops inline tasks and 147 supplies a custom executor. | 06X reads through a saved alias before joining. 21X submits one request twice. Both must reach the offending operation. |
| Erased shared receiver | 462 invokes one helper with two layouts and recovers one owner while continuing to read the other | 463X uses the recovered receiver. 464X hides a global read in the second implementation. |
| Virtual access bounds | 353 reads a shared receiver under an explicit read bound | 357X recovers before dispatch. 460X delegates a read under an empty bound. 32X and 33X exceed the bound through a helper or global. |
| Shared read authority | 452 forwards a copied concurrent handle and delegates the representation read to a readonly helper. 453 repeats shared reads and recovery in a loop | 454X reads an expired view after sharing again. 455X reads the owner alongside a live view. 338X and 348X use expired shared handles directly and through a record. 339X uses an ordinary alias predating sharing. |
| Projected authority | 336 writes an independent sibling. 456 shares both fields and recovers each independently. | 345X copies the containing record. 457X writes the still-shared sibling. 458X and 459X form ordinary references even though no read follows. |
| Ordinary authority | Concurrency 333 copies a shared handle, 344 keeps sequential aliases legal and 337 recovers access | 334X reads shared storage, 346X replaces it and 362X reads it after conditional sharing |
| Projected construction | `projected_init` initializes two sibling result fields through calls and reads both references | A partial result must not publish the uninitialized sibling |
| Dynamic array | `dynamic_array_straight`, `dynamic_array_reserved`, `dynamic_array_growth` | `dynamic_array_stale` reads an element through an alias saved before reserve |
| Element observation without System | `array_view_live` reads the saved element and `array_view_failed_growth` reads it through two functions after the allocator rejects the second request | `array_view_stale` reads the same element after successful growth. Require a retired backing or expired generation diagnostic at the saved read. |
| Distinct allocator implementations | `array_view_two_allocators` constructs with CAllocator and reads the saved element after a different provider refuses growth | The refusal-only provider needs no release capture. A missing capture cannot justify a successful result that exports it. |
| Owned elements | `array_owned_strings_straight`, `array_owned_strings`, `array_owned_strings_loop_refreshed` | `array_owned_strings_stale` and `array_owned_strings_loop_saved` retain old observations |
| String | `string_straight`, `string_growth` | `string_stale` uses an expired borrow |
| Acquisition and forwarding | types 432 repeatedly acquires, moves through an observation, forwards and establishes storage. `allocation_outcome_forwarding` exercises the System entry. | types 433X reuses the saved observation after establishment |
| Control and ownership | `decision_outcome`, `decision_custody` | `decision_custody_stale` consumes through an alias saved before replacement |
| Anonymous owners | Ownership 425 counts both destructions across nested calls, including aliased captures | Ownership 426X invalidates the other input's capture during argument evaluation. Its destructor must fail even though the result is usable. |
| Owners in storage | Ownership 427 takes either member through a borrow, checks the sibling and counts both destructions, also with aliased captures | Ownership 428X destroys the result first. Only the destructor of the member left in storage reads the expired capture. |
| Typed initialization | Ownership 429 moves a pair through an external library into a vacant position, then takes one member. The second transfer uses aliased captures | Ownership 430X retires the remaining capture after the first destruction. Scope exit must fail in the second destructor. |
| Erased transfer | Polymorphism 391 calls two layouts through one erased function. Each returns a selected owner without accessing its captures. The second pair aliases its counters | Polymorphism 392X expires the selected capture before explicit destruction. Require the generation failure in the destructor |

The System controls share an entry dependency. The independent
`array_loop_heap` control grows from capacity one through eight pushes
with CAllocator and checks the last element. If they stop at the same
dependency, isolate that dependency once. Keep the independent CAllocator
control in [frontend tests](../../src/4_semantics/frontend_test_support.zig)
using `-Dtest-filter='compositional array growth'`. Pair the ordinary
[loop parameter](../../tests/feature_tests/collections/183_dynamic_array_push_through_loop_parameter/main.rg)
with the [saved view](../../tests/feature_tests/collections/184X_loop_push_invalidates_array_view/main.rg).
These controls distinguish compiler integration from the loop proof.

Record the [first diagnostics](../safety_consolidation.md#cross-boundary-evidence)
in one place. Keep System failures separate from the independent probes.

## Isolated owner transfer

Run `array_owner_custody` with CAllocator to reach insertion without
System, String construction or generic error unwrapping. At `01fa2f31a`
the first unsupported operation is `trusted_opaque_move_in` in
`MaybeUninit.rg`. With [open member transfers](../safety_consolidation.md#owner-populations-across-calls)
the diagnostic moves to `push_assume_capacity` in `DynamicArray.rg`.
The lifetime dependency has no distinct storage target there. This is
still a blocked positive. The external two-slot control checks actual
member transfers separately. Even an empty array of owners requires
the corresponding extraction during cleanup analysis.

The program grows from capacity one. No destructor may run during growth.
At scope exit, four calls with weights 1, 5, 25 and 125 must sum to 156.
With four calls, each base-five digit counts destructions of one input
without carrying. This distinguishes duplicate destruction paired with a
lost owner from correct cleanup, independently of destruction order.
